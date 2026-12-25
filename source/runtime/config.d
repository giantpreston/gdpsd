module config;

import std.conv : to;
import std.file : exists, readText;
import std.process : environment;
import std.string : endsWith, startsWith, strip, split, toLower;
import vibe.inet.url : parseUserURL;

private string[string] fileEnvironment;
shared static this()
{
    if (!exists(".env")) return;
    foreach (line; readText(".env").splitLines) {
        auto value = line.strip;
        if (!value.length || value[0] == '#') continue;
        auto separator = value.indexOf('=');
        if (separator > 0) fileEnvironment[value[0 .. separator].strip] = value[separator + 1 .. $].strip;
    }
}

private string env(string key, string fallback = "")
{
    auto value = environment.get(key, "");
    if (!value.length) value = fileEnvironment.get(key, "");
    if (!value.length && key == "WEBHOOK") value = fileEnvironment.get("webhook", "");
    if (!value.length && key == "WEBHOOK") value = environment.get("webhook", "");
    value = value.strip;
    return value.length ? value : fallback;
}

double number(string key, double fallback)
{
    auto value = env(key);
    if (!value.length) return fallback;
    try return value.to!double;
    catch (Exception) return fallback;
}

bool boolean(string key, bool fallback = false)
{
    auto value = env(key);
    if (!value.length) return fallback;
    value = value.toLower;
    return value == "1" || value == "true" || value == "yes" || value == "on";
}

string normalizePath(string value, string fallback = "/dashboard")
{
    value = value.strip;
    if (!value.length) value = fallback;
    if (value[0] != '/') value = "/" ~ value;
    while (value.length > 1 && value.endsWith("/")) value = value[0 .. $ - 1];
    return value;
}

string normalizePublicUrl(string value, string name)
{
    if (!value.length) return "";
    try {
        auto uri = parseUserURL(value, "");
        if ((uri.schema != "http" && uri.schema != "https") || !uri.host.length ||
            uri.username.length || uri.password.length || uri.queryString.length || uri.anchor.length)
            throw new Exception(name ~ " must be an absolute HTTP or HTTPS URL without credentials, query, or fragment");
        auto path = uri.pathString;
        while (path.length && path[$ - 1] == '/') path = path[0 .. $ - 1];
        return uri.schema ~ "://" ~ uri.host ~ path;
    } catch (Exception error) {
        if (error.msg.startsWith(name)) throw error;
        throw new Exception(name ~ " must be an absolute HTTP or HTTPS URL");
    }
}

struct DashboardConfig
{
    string path = "/dashboard";
    string user;
    string password;
    int accountId;
    bool secureCookies;
    int trustProxyHops;
    string mode = "account";
}

struct PluginConfig
{
    bool enabled = true;
    string directory = "plugins";
}

struct SecurityConfig
{
    int rateLimitPerMinute = 350;
    int dashboardAttemptsPerWindow = 10;
}

struct ChestConfig
{
    double wait;
    double minOrbs;
    double maxOrbs;
    double minDiamonds;
    double maxDiamonds;
    double minKeys;
    double maxKeys;
}

struct RewardsConfig
{
    ChestConfig chest1;
    ChestConfig chest2;
}

struct Config
{
    string webhook;
    int port;
    string publicUrl;
    string songBaseUrl;
    double maxAudioFilesize;
    string newsVersion;
    string motd;
    string icon;
    string proglang;
    DashboardConfig dashboard;
    PluginConfig plugins;
    SecurityConfig security;
    RewardsConfig rewards;
}

Config loadConfig()
{
    Config result;
    result.webhook = env("WEBHOOK", "https://discord.com/api/webhooks/tung/dihh");
    result.port = cast(int)number("PORT", number("GDPS_PORT", 10000));
    result.publicUrl = normalizePublicUrl(env("PUBLIC_URL"), "PUBLIC_URL");
    result.songBaseUrl = normalizePublicUrl(env("SONG_BASE_URL"), "SONG_BASE_URL");
    result.maxAudioFilesize = number("MAX_AUDIO_FILESIZE", 100);
    if (result.maxAudioFilesize < 0) throw new Exception("MAX_AUDIO_FILESIZE must be non-negative");
    result.newsVersion = env("NEWS_VERSION", "5");
    foreach (ch; result.newsVersion)
        if (ch < '0' || ch > '9') throw new Exception("NEWS_VERSION must be a non-negative integer");
    result.motd = env("MOTD", "A GDPSnode Private Server.");
    result.icon = env("ICON", "https://raw.githubusercontent.com/Kingminer7/gdps-switcher/refs/heads/main/resources/gdlogo.png");
    result.proglang = env("PROGLANG", "js");
    result.dashboard.path = normalizePath(env("DASHBOARD_PATH"));
    result.dashboard.user = env("DASHBOARD_USER");
    result.dashboard.password = env("DASHBOARD_PASSWORD");
    result.dashboard.accountId = cast(int)number("DASHBOARD_ACCOUNT_ID", 0);
    result.dashboard.secureCookies = boolean("DASHBOARD_SECURE_COOKIES");
    result.dashboard.trustProxyHops = cast(int)number("TRUST_PROXY_HOPS", number("TRUST_PROXY", 0));
    if (result.dashboard.trustProxyHops < 0) result.dashboard.trustProxyHops = 0;
    result.dashboard.mode = env("DASHBOARD_LOGIN_MODE", "account").toLower;
    if (result.dashboard.mode != "account" && result.dashboard.mode != "legacy" && result.dashboard.mode != "both")
        result.dashboard.mode = "account";
    result.plugins.enabled = boolean("ENABLE_PLUGINS", true);
    result.plugins.directory = env("PLUGINS_DIR", "plugins");
    result.security.rateLimitPerMinute = cast(int)number("RATE_LIMIT_PER_MINUTE", 350);
    result.security.dashboardAttemptsPerWindow = cast(int)number("DASHBOARD_ATTEMPTS_PER_WINDOW", 10);
    result.rewards.chest1 = ChestConfig(
        number("CHEST1_WAIT", 14400), number("CHEST1_MIN_ORBS", 20), number("CHEST1_MAX_ORBS", 100),
        number("CHEST1_MIN_DIAMONDS", 1), number("CHEST1_MAX_DIAMONDS", 3),
        number("CHEST1_MIN_KEYS", 1), number("CHEST1_MAX_KEYS", 3));
    result.rewards.chest2 = ChestConfig(
        number("CHEST2_WAIT", 86400), number("CHEST2_MIN_ORBS", 100), number("CHEST2_MAX_ORBS", 200),
        number("CHEST2_MIN_DIAMONDS", 5), number("CHEST2_MAX_DIAMONDS", 10),
        number("CHEST2_MIN_KEYS", 1), number("CHEST2_MAX_KEYS", 3));
    return result;
}

import std.string : indexOf, splitLines;
