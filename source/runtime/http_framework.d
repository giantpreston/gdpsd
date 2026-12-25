module http_framework;

import std.algorithm : canFind;
import std.array : appender;
import std.string : split, strip, toLower;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;

enum DefaultBodyLimit = 32 * 1024 * 1024;
enum LevelTransferBodyLimit = 50 * 1024 * 1024;

string normalizeRequestPath(string path)
{
    auto query = path.indexOf('?');
    auto pathname = query < 0 ? path : path[0 .. query];
    auto suffix = query < 0 ? "" : path[query .. $];
    auto output = appender!string;
    bool slash;
    foreach (ch; pathname) {
        if (ch == '/') {
            if (!slash) output.put(ch);
            slash = true;
        } else {
            slash = false;
            output.put(ch);
        }
    }
    return output.data ~ suffix;
}

string pathOnly(string url)
{
    auto index = url.indexOf('?');
    return index < 0 ? url : url[0 .. index];
}

bool isLevelTransfer(string path)
{
    auto pathname = pathOnly(path);
    return pathname == "/uploadGJLevel21.php" || pathname == "/downloadGJLevel22.php";
}

bool isFormContentType(string contentType)
{
    auto normalized = contentType.split(";")[0].strip.toLower;
    return normalized == "application/x-www-form-urlencoded" ||
        normalized == "multipart/form-data";
}

bool isDashboardJson(string path, string contentType, string dashboardPath)
{
    auto pathname = pathOnly(path);
    return (pathname == dashboardPath || pathname.startsWith(dashboardPath ~ "/")) &&
        contentType.split(";")[0].strip.toLower == "application/json";
}

size_t bodyLimitFor(string path) { return isLevelTransfer(path) ? LevelTransferBodyLimit : DefaultBodyLimit; }

string clientAddress(HTTPServerRequest req)
{
    auto remote = req.peer;
    return remote.length ? remote : "unknown";
}

void setCoreHeaders(HTTPServerResponse res)
{
    res.headers["Server"] = "Apache/2.4.52 (Ubuntu)";
    res.headers["X-Powered-By"] = "PHP/8.1.2-1ubuntu2.22";
}

import std.string : indexOf, startsWith;
