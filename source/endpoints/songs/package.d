module endpoints.songs;

import std.conv : to;
import std.array : join;
import std.string : indexOf, split, strip, toLower;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.auth : common;
import endpoints.database : first, query;
import endpoints.forms : field, integer;
import endpoints.responses : text;
import config : loadConfig;
import utils : number, getPublicBaseUrl;

void registerEndpoints(URLRouter router)
{
    router.post("/getCustomContentURL.php", &handle);
    router.post("/getGJSongInfo.php", &handle);
    router.post("/getGJSongUsage.php", &handle);
}

private void handle(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = request.requestPath.toString;
    if (path == "/getCustomContentURL.php") {
        auto cfg = loadConfig();
        auto host = request.headers.get("Host", "");
        auto forwardedProto = cfg.dashboard.trustProxyHops > 0
            ? request.headers.get("X-Forwarded-Proto", "") : "";
        auto comma = forwardedProto.indexOf(',');
        if (comma >= 0) forwardedProto = forwardedProto[0 .. comma];
        forwardedProto = forwardedProto.strip.toLower;
        auto publicUrl = getPublicBaseUrl(host, cfg.publicUrl, forwardedProto, cfg.dashboard.trustProxyHops);
        return text(response, publicUrl.length ? publicUrl ~ "/content" : "-1");
    }
    if (!common(request, response)) return;
    if (path == "/getGJSongInfo.php") return songInfo(request, response);
    if (path == "/getGJSongUsage.php") return songUsage(request, response);
    text(response, "-1");
}

private void songInfo(HTTPServerRequest request, HTTPServerResponse response)
{
    auto id = number(field(request, "songID"));
    auto schedule = first("SELECT scheduled FROM lib_update_scheduling WHERE id=0");
    import std.datetime : Clock;
    if (schedule is null || integer(schedule.get("scheduled", "0")) <= Clock.currTime.toUnixTime * 1000) {
        import soundlib : ensureMusicLibrary;
        ensureMusicLibrary();
    }
    if (!id.length) return text(response, "-1");
    auto song = first("SELECT * FROM songs WHERE ID=?", id);
    if (song is null) return text(response, "-1");
    if (integer(song.get("allowedForUse", "0")) != 1) return text(response, "-2");
    text(response, "1~|~" ~ id ~ "~|~2~|~" ~ song.get("name", "") ~
        "~|~3~|~" ~ song.get("artistID", "") ~ "~|~4~|~" ~ song.get("artistName", "") ~
        "~|~5~|~" ~ song.get("size", "") ~ "~|~6~|~" ~ song.get("videoID", "") ~
        "~|~7~|~" ~ song.get("youtubeURL", "") ~ "~|~10~|~" ~ song.get("link", "") ~
        "~|~11~|~" ~ song.get("platform", "") ~ "~|~16~|~" ~ song.get("downloadSoundtrackOverride", ""));
}

private void songUsage(HTTPServerRequest request, HTTPServerResponse response)
{
    auto id = number(field(request, "songID"));
    if (!id.length) return text(response, "-1");
    auto song = first("SELECT * FROM songs WHERE ID=?", id);
    if (song is null || integer(song.get("allowedForUse", "0")) == 0) return text(response, "-1");
    auto usage = first("SELECT COUNT(*) AS total," ~
        "SUM(CASE WHEN starStars>0 THEN 1 ELSE 0 END) AS rated," ~
        "SUM(CASE WHEN starStars>0 THEN downloads ELSE 0 END) AS downloads " ~
        "FROM levels WHERE songID=?", id);
    auto groups = query("SELECT rating,difficulty,COUNT(*) AS amount FROM (" ~
        "SELECT CASE WHEN starEpic=3 THEN 4 WHEN starEpic=2 THEN 3 WHEN starEpic=1 THEN 2 " ~
        "WHEN featured=1 THEN 1 ELSE 0 END AS rating," ~
        "CASE WHEN starAuto=1 THEN 0 WHEN starDemon=1 THEN 6 ELSE starDifficulty END AS difficulty " ~
        "FROM levels WHERE songID=? AND starStars>0) GROUP BY rating,difficulty ORDER BY rating,difficulty", id);
    string[] groupingStrings;
    foreach (group; groups)
        groupingStrings ~= group.get("rating", "0") ~ ":" ~ group.get("difficulty", "0") ~ ":" ~ group.get("amount", "0");
    text(response, integer(usage.get("total", "0")).to!string ~ "," ~
        integer(usage.get("rated", "0")).to!string ~ "," ~
        integer(usage.get("downloads", "0")).to!string ~ "#" ~ join(groupingStrings, "|"));
}
