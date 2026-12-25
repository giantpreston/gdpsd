module endpoints.rewards;

import std.base64 : Base64;
import std.conv : to;
import std.math : floor;
import std.random : uniform, rndGen;
import std.string : replace;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : execute, first;
import endpoints.forms : cleaned, field, integer;
import endpoints.responses : text;
import config : loadConfig, ChestConfig;
import utils : number, charclean, xorCipher, genSolo4;

void registerEndpoints(URLRouter router)
{
    router.post("/getGJRewards.php", &handle);
    router.post("/getGJSecretReward.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    if (!common(request, response)) return;
    auto path = request.requestPath.toString;
    if (path == "/getGJRewards.php") return dailyRewards(request, response);
    if (path == "/getGJSecretReward.php") return secretReward(request, response);
    text(response, "-1");
}

private void dailyRewards(HTTPServerRequest request, HTTPServerResponse response)
{
    long accountID, uuid, rewardType;
    if (!parseDefaultZero(field(request, "accountID"), accountID) ||
        !parseDefaultZero(field(request, "uuid"), uuid) ||
        !parseDefaultZero(field(request, "rewardType"), rewardType)) return text(response, "-1");
    auto udid = cleaned(field(request, "udid"));
    auto gjp2 = cleaned(field(request, "gjp2"));
    if (allDigits(udid) || (!accountID && !uuid && !udid.length)) return text(response, "-1");
    if (accountID) {
        auto account = first("SELECT accountID,gjp2,isDisabled FROM accounts WHERE accountID=?", accountID);
        if (account is null || integer(account.get("isDisabled", "0")) == 1 ||
            !gjp2.length || account.get("gjp2", "") != gjp2) return text(response, "-1");
    }

    auto profileID = accountID ? accountID : (uuid > 1 ? uuid - 1 : 0);
    auto profile = accountID ? first("SELECT * FROM profiles WHERE accountID=?", accountID) : null;
    if (accountID && profile is null) return text(response, "-1");
    auto cfg = loadConfig();
    auto currentTime = now() + 100;
    auto chest1time = profile is null ? 0 : integer(profile.get("chest1time", "0"));
    auto chest1count = profile is null ? 0 : integer(profile.get("chest1count", "0"));
    auto chest2time = profile is null ? 0 : integer(profile.get("chest2time", "0"));
    auto chest2count = profile is null ? 0 : integer(profile.get("chest2count", "0"));
    auto chest1left = cfg.rewards.chest1.wait - (currentTime - chest1time) > 0
        ? cfg.rewards.chest1.wait - (currentTime - chest1time) : 0;
    auto chest2left = cfg.rewards.chest2.wait - (currentTime - chest2time) > 0
        ? cfg.rewards.chest2.wait - (currentTime - chest2time) : 0;
    if (rewardType == 1 || rewardType == 2) {
        if (profile !is null && (rewardType == 1 ? chest1left : chest2left) != 0)
            return text(response, "-1");
        if (rewardType == 1) {
            chest1count++;
            chest1time = currentTime;
            chest1left = cfg.rewards.chest1.wait;
            if (profile !is null)
                execute("UPDATE profiles SET chest1count=?,chest1time=? WHERE accountID=?",
                    chest1count, chest1time, accountID);
        } else {
            chest2count++;
            chest2time = currentTime;
            chest2left = cfg.rewards.chest2.wait;
            if (profile !is null)
                execute("UPDATE profiles SET chest2count=?,chest2time=? WHERE accountID=?",
                    chest2count, chest2time, accountID);
        }
    }
    auto decodedCheck = decodeCheck(field(request, "chk"), false);
    auto payload = "PrStn:" ~ profileID.to!string ~ ":" ~ decodedCheck ~ ":" ~ udid ~
        ":" ~ accountID.to!string ~ ":" ~ formatNumber(chest1left) ~ ":" ~
        chestReward(cfg.rewards.chest1) ~ ":" ~ chest1count.to!string ~ ":" ~
        formatNumber(chest2left) ~ ":" ~ chestReward(cfg.rewards.chest2) ~ ":" ~
        chest2count.to!string ~ ":" ~ rewardType.to!string;
    auto encoded = Base64.encode(xorCipher(cast(ubyte[])payload.dup, "59182"))
        .idup.replace("/", "_").replace("+", "-");
    text(response, "PrStn" ~ encoded ~ "|" ~ genSolo4(encoded));
}

private void secretReward(HTTPServerRequest request, HTTPServerResponse response)
{
    auto accountID = integer(number(field(request, "accountID")));
    auto gjp2 = cleaned(field(request, "gjp2"));
    auto rewardKey = charclean(field(request, "rewardKey"));
    auto decodedCheck = decodeCheck(field(request, "chk"), true);
    auto currentTime = now();
    if (!accountID || !gjp2.length || gjp2.length != 40 || !rewardKey.length || decodedCheck is null)
        return text(response, "-1");
    auto account = first("SELECT accountID,isDisabled FROM accounts WHERE accountID=? AND gjp2=?",
        accountID, gjp2);
    if (account is null || integer(account.get("isDisabled", "0")) == 1)
        return text(response, "-1");
    auto encodedKey = Base64.encode(cast(ubyte[])rewardKey.dup).idup;
    auto reward = first("SELECT * FROM secret_rewards WHERE code=?", encodedKey);
    if (reward is null) return text(response, "-1");
    auto uses = integer(reward.get("uses", "0"));
    auto duration = integer(reward.get("duration", "0"));
    auto createdAt = integer(reward.get("createdAt", "0"));
    auto rewardID = integer(reward.get("rewardID", "0"));
    if ((uses != -1 && uses <= 0) || (duration != 0 && createdAt + duration <= currentTime))
        return text(response, "-1");
    if (first("SELECT 1 FROM content_increments WHERE accountID=? AND contentID=? AND contentType=?",
        accountID, rewardID, "secret_reward") !is null) return text(response, "-1");

    try {
        execute("BEGIN");
        if (!execute("INSERT OR IGNORE INTO content_increments(accountID,contentID,contentType) VALUES(?,?,?)",
            accountID, rewardID, "secret_reward")) throw new Exception("Reward already redeemed");
        if (uses > 0 && !execute("UPDATE secret_rewards SET uses=uses-1 WHERE rewardID=? AND uses>0", rewardID))
            throw new Exception("Reward is exhausted");
        execute("COMMIT");
    } catch (Throwable) {
        try execute("ROLLBACK"); catch (Throwable) {}
        return text(response, "-1");
    }

    auto responseRewards = reward.get("rewards", "") ~ ",8,0";
    auto rewardCount = responseRewards.split(",").length / 2.0;
    auto chestType = rewardCount > 1 ? 2 : 1;
    auto payload = "PrStn:" ~ decodedCheck ~ ":" ~ rewardID.to!string ~ ":" ~
        chestType.to!string ~ ":" ~ responseRewards;
    auto encoded = Base64.encode(xorCipher(cast(ubyte[])payload.dup, "59182"))
        .idup.replace("/", "_").replace("+", "-");
    while (encoded.length && encoded[$-1] == '=') encoded = encoded[0 .. $-1];
    text(response, "PrStn" ~ encoded ~ "|" ~ genSolo4(encoded));
}

private string decodeCheck(string value, bool sanitize)
{
    if (sanitize) value = charclean(value);
    if (value.length <= 5) return null;
    auto encoded = value[5 .. $].replace("-", "+").replace("_", "/");
    while (encoded.length % 4) encoded ~= "=";
    try {
        auto decoded = Base64.decode(encoded);
        return cast(string)xorCipher(decoded, "59182");
    } catch (Throwable) {
        return null;
    }
}

private string chestReward(ChestConfig chest)
{
    immutable int[6] items = [1, 2, 3, 4, 5, 6];
    auto item = items[uniform(0, items.length, rndGen)];
    return randomBetween(chest.minOrbs, chest.maxOrbs) ~ "," ~
        randomBetween(chest.minDiamonds, chest.maxDiamonds) ~ "," ~
        item.to!string ~ "," ~ randomBetween(chest.minKeys, chest.maxKeys);
}

private string randomBetween(double minimum, double maximum)
{
    auto value = floor(uniform(0.0, 1.0, rndGen) * (maximum - minimum + 1)) + minimum;
    return formatNumber(value);
}

private string formatNumber(double value)
{
    if (value == cast(long)value) return (cast(long)value).to!string;
    return value.to!string;
}

private bool parseDefaultZero(string input, out long value)
{
    if (!input.length) {
        value = 0;
        return true;
    }
    auto digits = number(input);
    if (!digits.length) return false;
    try {
        value = digits.to!long;
        return true;
    } catch (Exception) {
        return false;
    }
}

private bool allDigits(string value)
{
    if (!value.length) return false;
    foreach (ch; value) if (ch < '0' || ch > '9') return false;
    return true;
}

private long now()
{
    import std.datetime : Clock;
    return Clock.currTime.toUnixTime;
}

import std.array : split;
