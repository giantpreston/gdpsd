module endpoints.users;

import std.algorithm : sort;
import std.array : join;
import std.conv : to;
import std.string : strip;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : Record, execute, first, query;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import utils : number, normalizeUsername;

void registerEndpoints(URLRouter router)
{
    router.post("/getGJUserInfo20.php", &handle);
    router.post("/getGJUserList20.php", &handle);
    router.post("/getGJUsers20.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto path = request.requestPath.toString;
    if (path == "/getGJUserInfo20.php") return userInfo(request, response);
    if (path == "/getGJUserList20.php") return userList(request, response);
    if (path == "/getGJUsers20.php") return userLookup(request, response);
    text(response, "-1");
}

private void userInfo(HTTPServerRequest request, HTTPServerResponse response)
{
    auto userID = integer(number(field(request, "targetAccountID")));
    auto viewer=integer(number(field(request,"accountID")));
    if (userID <= 0) return text(response,"-1");
    auto profile=first("SELECT * FROM profiles WHERE accountID=?",userID);
    auto targetAccount=first("SELECT leaderboardBan,isDisabled FROM accounts WHERE accountID=?",userID);
    if (profile is null || targetAccount is null ||
        integer((*targetAccount).get("isDisabled","0")) == 1) return text(response,"-1");
    if (viewer>0) {
        auto auth=first("SELECT gjp2 FROM accounts WHERE accountID=?",viewer);
        if (auth is null || (*auth).get("gjp2","")!=cleaned(field(request,"gjp2"))) return text(response,"-1");
        if (first("SELECT ID FROM blocks WHERE (person1=? AND person2=?) OR (person2=? AND person1=?)",userID,viewer,userID,viewer) !is null)
            return text(response,"-1");
    }
    auto p=*profile;
    auto follower=query("SELECT COUNT(*) AS total FROM follows WHERE person2=?",userID);
    auto rankRows=query("SELECT COUNT(*) AS total FROM profiles WHERE stars>? AND accountID IN (SELECT accountID FROM accounts WHERE isDisabled=0 AND leaderboardBan=0)",integer(p.get("stars","0")));
    auto rank=integer((*targetAccount).get("leaderboardBan","0")) == 1 ? 0 : (integer(rankRows[0].get("total","0"))+1);
    auto friendState=0;
    string appendix;
    auto followerCount=integer(follower[0].get("total","0"));
    auto followingCount=query("SELECT COUNT(*) AS total FROM follows WHERE person1=?",userID);
    auto followingField=viewer==userID && integer(followingCount[0].get("total","0"))>0 ? ":68:"~followingCount[0].get("total","0") : "";
    auto isFollowing=viewer>0 ? first("SELECT ID FROM follows WHERE person1=? AND person2=?",viewer,userID) !is null : false;
    auto followingFlag=viewer>0 ? ":69:"~(isFollowing ? "1" : "0") : "";
    if(viewer==userID) {
        auto friendReq=query("SELECT COUNT(*) AS total FROM friendreqs WHERE toAccountID=? AND ignored=0",userID);
        auto unreadThreads=query("SELECT COUNT(*) AS total FROM thread_messages tm " ~
            "JOIN thread_members m ON m.threadID=tm.threadID JOIN threads t ON t.threadID=m.threadID " ~
            "WHERE m.accountID=? AND m.hidden=0 AND m.muted=0 AND " ~
            "(m.status=1 OR (t.isDM=1 AND m.status=0) OR (t.isDM=0 AND m.status=2)) " ~
            "AND tm.messageID>MAX(m.lastReadMessageID,m.clearedBeforeID) AND tm.accountID!=m.accountID " ~
            "AND (m.status!=2 OR tm.messageID<=m.removedAtMessageID)",userID);
        auto unreadLegacy=query("SELECT COUNT(*) AS total FROM messages WHERE toAccountID=? AND isNew=1",userID);
        auto unreadNotifications=query("SELECT COUNT(*) AS total FROM notifications WHERE toAccountID=? AND isNew=1",userID);
        auto newFriends=query("SELECT COUNT(*) AS total FROM friendships WHERE (person1=? AND isNew2=1) OR (person2=? AND isNew1=1)",userID,userID);
        appendix=":38:"~(integer(unreadThreads[0].get("total","0"))+
            integer(unreadLegacy[0].get("total","0"))).to!string~":39:"~friendReq[0].get("total","0")~
            ":40:"~newFriends[0].get("total","0")~":65:"~unreadNotifications[0].get("total","0");
    } else if(viewer>0) {
        auto incoming=first("SELECT ID,comment,uploadDate FROM friendreqs WHERE accountID=? AND toAccountID=? AND ignored=0",userID,viewer);
        if(incoming !is null) {
            friendState=3;
            appendix=":32:"~(*incoming).get("ID","")~":35:"~(*incoming).get("comment","")~":37:"~relativeTime(integer((*incoming).get("uploadDate","0")));
        } else if(first("SELECT ID FROM friendreqs WHERE toAccountID=? AND accountID=?",userID,viewer) !is null) friendState=4;
        else if(first("SELECT ID FROM friendships WHERE (person1=? AND person2=?) OR (person2=? AND person1=?)",viewer,userID,viewer,userID) !is null) friendState=1;
    }
    auto setting=p;
    auto result="1:"~p.get("userName","")~":2:"~(userID+1).to!string~":13:"~p.get("coins","0")~":17:"~p.get("userCoins","0")~
        ":10:"~p.get("color1","0")~":11:"~p.get("color2","0")~":51:"~p.get("color3","0")~":3:"~p.get("stars","0")~
        ":46:"~p.get("diamonds","0")~":52:"~p.get("moons","0")~":4:"~p.get("demons","0")~                ":8:"~roundedNumber(p.get("creatorPoints","0"))~
        ":18:"~setting.get("mS","1")~":19:"~setting.get("frS","0")~":50:"~setting.get("cS","0")~":20:"~setting.get("youtubeurl","")~
        ":21:"~setting.get("accIcon","0")~":22:"~setting.get("accShip","0")~":23:"~setting.get("accBall","0")~":24:"~setting.get("accBird","0")~
        ":25:"~setting.get("accDart","0")~":26:"~setting.get("accRobot","0")~":28:"~setting.get("accGlow","0")~":43:"~setting.get("accSpider","0")~
        ":48:"~setting.get("accExplosion","0")~":53:"~setting.get("accSwing","0")~":54:"~setting.get("accJetpack","0")~":30:"~rank.to!string~
        ":16:"~userID.to!string~":31:"~friendState.to!string~":44:"~setting.get("twitter","")~":45:"~setting.get("twitch","")~
        ":49:"~setting.get("modLevel","0")~":55:"~setting.get("dinfo","")~":56:"~setting.get("sinfo","")~":57:"~setting.get("pinfo","")~
        ":58:"~setting.get("discord","")~":59:"~setting.get("instagram","")~":60:"~setting.get("tiktok","")~":61:"~setting.get("custom","")~
        ":62:"~setting.get("gF","1")~":63:"~setting.get("gO","2")~
        (followerCount>0 ? ":67:"~followerCount.to!string : "")~followingField~followingFlag~appendix~":29:1";
    text(response,result);
}

private void userList(HTTPServerRequest request, HTTPServerResponse response)
{
    auto rawType = field(request, "type");
    auto type = rawType.length ? integer(number(rawType), -1) : 0;
    auto accountID = integer(number(field(request, "accountID")));
    auto auth=first("SELECT gjp2,isDisabled FROM accounts WHERE accountID=?",accountID);
    if(auth is null || (*auth).get("gjp2","")!=cleaned(field(request,"gjp2")) ||
        integer((*auth).get("isDisabled","0")) == 1) return text(response,"-1");
    if(type!=0 && type!=1 && type!=3 && type!=4)return text(response,"-1");
    execute("DELETE FROM friendreqs WHERE toAccountID=? AND uploadDate<=?",accountID,unixTime()-120*24*60*60);
    string[] people;
    long[string] statusMap;
    if(type==0) {
        auto friendships=query("SELECT person1,isNew1,person2,isNew2,friendsSince FROM friendships WHERE person1=? OR person2=?",accountID,accountID);
        if(!friendships.length)return text(response,"-2");
        foreach(friendship;friendships) {
            auto firstSide=integer(friendship.get("person1","0"))==accountID;
            auto person=firstSide ? friendship.get("person2","0") : friendship.get("person1","0");
            people~=person;
            statusMap[person]=integer(friendship.get(firstSide ? "isNew2" : "isNew1","0"));
            statusMap[person~":friendsSince"]=integer(friendship.get("friendsSince","0"));
        }
        execute("UPDATE friendships SET isNew1=0 WHERE person2=?",accountID);
        execute("UPDATE friendships SET isNew2=0 WHERE person1=?",accountID);
    } else {
        auto sql=type==1 ? "SELECT person2 FROM blocks WHERE person1=?" :
            type==3 ? "SELECT person2,timestamp FROM follows WHERE person1=?" : "SELECT person2 FROM mutes WHERE person1=?";
        auto entries=query(sql,accountID);
        if(!entries.length)return text(response,"-2");
        foreach(entry;entries) {
            auto person=entry.get("person2","0");
            people~=person;
            if(type==3)statusMap[person~":friendsSince"]=integer(entry.get("timestamp","0"));
        }
    }
    string[] result;
    foreach(person;people) {
        auto row=first("SELECT p.userName,p.accountID,p.icon,p.color1,p.color2,p.iconType,p.special,p.stars,p.demons,p.moons,p.creatorPoints,a.isDisabled FROM profiles p JOIN accounts a ON a.accountID=p.accountID WHERE p.accountID=?",integer(person));
        if(row is null || integer((*row).get("isDisabled","1")))continue;
        auto p=*row;
        result ~= "1:"~p.get("userName","")~":2:"~(integer(p.get("accountID","0"))+1).to!string~":3:"~p.get("stars","0")~
            ":4:"~p.get("demons","0")~":8:"~p.get("creatorPoints","0")~":9:"~p.get("icon","0")~":10:"~p.get("color1","0")~
            ":11:"~p.get("color2","0")~":14:"~p.get("iconType","0")~":15:"~p.get("special","0")~":16:"~p.get("accountID","")~
            ":41:"~statusMap.get(person,0).to!string~":52:"~p.get("moons","0")~":64:"~statusMap.get(person~":friendsSince",0).to!string;
    }
    text(response,result.length ? result.join("|") : "-1");
}

private void userLookup(HTTPServerRequest request, HTTPServerResponse response)
{
    auto search=cleaned(field(request,"str"));
    if(!search.length)return text(response,"-1");
    Record* profile;
    if (parseIntPrefix(search)) {
        double userNumber;
        try {
            auto raw = search.strip;
            auto hexStart = raw.length && (raw[0] == '+' || raw[0] == '-') ? 1 : 0;
            if (raw.length > hexStart + 2 && raw[hexStart] == '0' &&
                (raw[hexStart + 1] == 'x' || raw[hexStart + 1] == 'X')) {
                long hexValue;
                foreach (ch; raw[hexStart + 2 .. $]) {
                    auto digit = ch >= '0' && ch <= '9' ? ch - '0' :
                        ch >= 'a' && ch <= 'f' ? ch - 'a' + 10 :
                        ch >= 'A' && ch <= 'F' ? ch - 'A' + 10 : -1;
                    if (digit < 0) return text(response, "-1");
                    hexValue = hexValue * 16 + digit;
                }
                userNumber = cast(double)(raw[0] == '-' ? -hexValue : hexValue);
            } else userNumber = raw.to!double;
        }
        catch (Exception) return text(response, "-1");
        if (userNumber != userNumber || userNumber < long.min || userNumber > long.max ||
            userNumber != cast(long)userNumber) return text(response, "-1");
        profile = first("SELECT * FROM profiles WHERE accountID=?",cast(long)userNumber - 1);
    } else {
        profile = first("SELECT * FROM profiles WHERE LOWER(userName)=?",normalizeUsername(search));
    }
    if(profile is null)return text(response,"-1");
    auto p=*profile;
    auto account=first("SELECT isDisabled FROM accounts WHERE accountID=?",integer(p.get("accountID","0")));
    if(account is null || integer((*account).get("isDisabled","0")) == 1)return text(response,"-1");
    auto count=query("SELECT COUNT(*) AS count FROM profiles");
    auto result="1:"~p.get("userName","")~":2:"~(integer(p.get("accountID","0"))+1).to!string~
        ":3:"~p.get("stars","0")~":13:"~p.get("coins","0")~":17:"~p.get("userCoins","0")~
        ":9:"~p.get("icon","0")~":21:"~p.get("accIcon","0")~":22:"~p.get("accShip","0")~
        ":23:"~p.get("accBall","0")~":24:"~p.get("accBird","0")~":25:"~p.get("accDart","0")~
        ":26:"~p.get("accRobot","0")~":43:"~p.get("accSpider","0")~":53:"~p.get("accSwing","0")~
        ":54:"~p.get("accJetpack","0")~":28:"~p.get("accGlow","0")~":10:"~p.get("color1","0")~
        ":11:"~p.get("color2","0")~":51:"~p.get("color3","0")~":14:"~p.get("iconType","0")~
        ":15:"~p.get("special","0")~":16:"~p.get("accountID","0")~":8:"~p.get("creatorPoints","0")~
        ":4:"~p.get("demons","0")~":46:"~p.get("diamonds","0")~":52:"~p.get("moons","0")~
        "#"~count[0].get("count","0")~":0:1";
    text(response,result);
}

private string relativeTime(long timestamp)
{
    import utils : formatRelative = relativeTime;
    return formatRelative(timestamp);
}

private bool parseIntPrefix(string value)
{
    auto raw = value.strip;
    if (!raw.length) return false;
    size_t index;
    if (raw[0] == '+' || raw[0] == '-') index = 1;
    if (index >= raw.length) return false;
    if (raw.length > index + 2 && raw[index] == '0' &&
        (raw[index + 1] == 'x' || raw[index + 1] == 'X')) {
        foreach (ch; raw[index + 2 .. $])
            if ((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F'))
                return true;
        return false;
    }
    return raw[index] >= '0' && raw[index] <= '9';
}

private string roundedNumber(string input)
{
    import std.math : floor;
    try {
        auto value = input.to!double;
        return (cast(long)floor(value + 0.5)).to!string;
    } catch (Exception) {
        return "0";
    }
}

private long unixTime()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}
