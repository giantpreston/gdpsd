module app;

import vibe.vibe;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
import vibe.http.common : httpMethodString;
import std.algorithm : canFind;
import std.array : appender;
import std.base64 : Base64;
import std.conv : to;
import std.file : exists, isFile, read, readText;
import std.json;
import std.path : buildPath;
import std.process : environment;
import std.stdio : stderr, stdout;
import std.string : split, strip, startsWith, endsWith, toLower, replace, indexOf;
import std.zlib : compress;
import core.stdc.signal : SIGINT, SIGTERM, signal;
import vibe.core.log : LogLevel, setLogLevel;
import vibe.core.core : runTask;
import vibe.http.client : HTTPClientResponse, requestHTTP;
import vibe.http.common : HTTPMethod;
import config : Config, loadConfig;
import database : getDatabase, initializeDatabase, closeDatabase;
import hooks : registry;
import plugins : loadPlugins, activateDPlugins, triggerPluginHook, dispatchPluginRequest, unloadPlugins;
import http_framework : normalizeRequestPath, pathOnly, bodyLimitFor, isDashboardJson, isFormContentType, DefaultBodyLimit;
import rate_limit : RateLimiter;
import level_schedule : reconcileLevelSchedule;
import soundlib : ensureMusicLibrary;
import webhook : infoWebhook, warningWebhook;
import endpoints : registerEndpoints;
import dashboard : handleDashboardRequest;

private Config config;
private RateLimiter limiter;
private HTTPListener listener;
private bool shuttingDown;
private bool listenerStarted;
private __gshared int receivedSignalNumber;
private alias SignalHandler = extern(C) nothrow @nogc void function(int);
private __gshared SignalHandler previousSigint;
private __gshared SignalHandler previousSigterm;
private enum versionString = "6.2R";
private enum versionUrl = "https://raw.githubusercontent.com/giantpreston/gdpsnode/refs/heads/main/version.txt";

private void logInfo(Args...)(Args args)
{
    stdout.writeln(args);
    stdout.flush();
}

private extern(C) nothrow @nogc void captureSignal(int signalNumber)
{
    receivedSignalNumber = signalNumber;
    auto previous = signalNumber == SIGTERM ? previousSigterm : previousSigint;
    if (previous !is null && previous !is &captureSignal) previous(signalNumber);
}

private void installSignalCapture() nothrow
{
    previousSigint = signal(SIGINT, &captureSignal);
    previousSigterm = signal(SIGTERM, &captureSignal);
}

private void send(scope HTTPServerResponse res, string text, int status = 200, string contentType = "text/plain; charset=utf-8")
{
    res.writeBody(text, status, contentType);
}

private string contentType(string filename)
{
    auto lower = filename.toLower;
    if (lower.endsWith(".html")) return "text/html; charset=utf-8";
    if (lower.endsWith(".css")) return "text/css; charset=utf-8";
    if (lower.endsWith(".js")) return "text/javascript; charset=utf-8";
    if (lower.endsWith(".json")) return "application/json; charset=utf-8";
    if (lower.endsWith(".svg")) return "image/svg+xml";
    if (lower.endsWith(".png")) return "image/png";
    if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
    if (lower.endsWith(".webp")) return "image/webp";
    if (lower.endsWith(".ico")) return "image/x-icon";
    if (lower.endsWith(".mp3")) return "audio/mpeg";
    if (lower.endsWith(".dat") || lower.endsWith(".txt")) return "text/plain; charset=utf-8";
    if (lower.endsWith(".woff2")) return "font/woff2";
    if (lower.endsWith(".woff")) return "font/woff";
    return "application/octet-stream";
}

private bool serveStatic(scope HTTPServerRequest req, scope HTTPServerResponse res, string path, string prefix, string root, bool denyDotfiles = false)
{
    if (path != prefix && !path.startsWith(prefix ~ "/")) return false;
    auto relative = path.length > prefix.length ? path[prefix.length .. $] : "";
    if (relative.startsWith("/")) relative = relative[1 .. $];
    if (relative.length == 0) relative = "index.html";
    if (relative.toLower.canFind("%2e") || relative.toLower.canFind("%2f") || relative.toLower.canFind("%5c"))
        return false;
    foreach (part; relative.split("/"))
        if (part == ".." || (denyDotfiles && part.startsWith("."))) return false;
    auto filename = buildPath(root, relative);
    if (!exists(filename) || !isFile(filename)) return false;
    auto data = cast(const(ubyte)[])read(filename);
    res.writeBody(data, 200, contentType(filename));
    return true;
}

private JSONValue parseBody(string body, string mime)
{
    auto lowerMime = mime.toLower;
    if (lowerMime.startsWith("application/json")) {
        if (!body.length) return JSONValue.emptyObject;
        return parseJSON(body);
    }
    JSONValue parsed = JSONValue.emptyObject;
    if (lowerMime.startsWith("application/x-www-form-urlencoded")) {
        import vibe.inet.webform : parseURLEncodedForm;
        import vibe.inet.webform : FormFields;
        FormFields values;
        parseURLEncodedForm(body, values);
        foreach (pair; values.byKeyValue) parsed[pair.key] = JSONValue(pair.value);
    } else if (lowerMime.startsWith("multipart/form-data")) {
        string boundary;
        foreach (parameter; mime.split(";")) {
            auto value = parameter.strip;
            if (value.toLower.startsWith("boundary=")) {
                boundary = value["boundary=".length .. $].strip;
                if (boundary.length >= 2 && boundary[0] == '"' && boundary[$ - 1] == '"')
                    boundary = boundary[1 .. $ - 1];
                break;
            }
        }
        if (!boundary.length) throw new Exception("Multipart boundary is missing");
        auto delimiter = "--" ~ boundary;
        size_t cursor;
        while (cursor < body.length) {
            auto start = body.indexOf(delimiter, cursor);
            if (start < 0) break;
            auto partStart = start + delimiter.length;
            if (partStart + 2 <= body.length && body[partStart .. partStart + 2] == "--") break;
            if (partStart + 2 <= body.length && body[partStart .. partStart + 2] == "\r\n") partStart += 2;
            auto next = body.indexOf(delimiter, partStart);
            if (next < 0) break;
            auto part = body[partStart .. next];
            if (part.endsWith("\r\n")) part = part[0 .. $ - 2];
            auto separator = part.indexOf("\r\n\r\n");
            if (separator >= 0) {
                auto headers = part[0 .. separator];
                auto payload = part[separator + 4 .. $];
                auto lowerHeaders = headers.toLower;
                auto nameStart = lowerHeaders.indexOf("name=\"");
                if (nameStart >= 0) {
                    nameStart += 6;
                    auto nameEnd = headers.indexOf("\"", nameStart);
                    if (nameEnd > nameStart) {
                        auto name = headers[nameStart .. nameEnd].idup;
                        if (lowerHeaders.indexOf("filename=\"") >= 0) {
                            parsed[name] = JSONValue(Base64.encode(cast(const(ubyte)[])payload).idup);
                            auto fileStart = lowerHeaders.indexOf("filename=\"") + 10;
                            auto fileEnd = headers.indexOf("\"", fileStart);
                            if (fileEnd >= fileStart) parsed["_filename"] = JSONValue(headers[fileStart .. fileEnd].idup);
                        } else parsed[name] = JSONValue(payload.idup);
                    }
                }
            }
            cursor = next;
        }
    }
    return parsed;
}

private string requestContentType(HTTPServerRequest req)
{
    foreach (key, value; req.headers.byKeyValue)
        if (key.toLower == "content-type") return value;
    return req.contentType;
}

private string jsonString(JSONValue value)
{
    if (value.type == JSONType.string) return value.str;
    if (value.type == JSONType.integer) return value.integer.to!string;
    return "";
}

private void applyBridgeResponse(scope HTTPServerResponse res, string responseJson)
{
    try {
        auto response = parseJSON(responseJson);
        if (!("matched" in response) || !response["matched"].boolean) {
            send(res, "-1");
            return;
        }
        auto status = "statusCode" in response ? cast(int)response["statusCode"].integer : 200;
        auto headers = response["headers"];
        if (headers.type == JSONType.object) {
            foreach (key, value; headers.object)
                res.headers[key] = value.str;
        }
        auto body = "body" in response ? jsonString(response["body"]) : "";
        if (headers.type == JSONType.object && "content-type" in headers)
            send(res, body, status, headers["content-type"].str);
        else send(res, body, status);
    } catch (Throwable) {
        send(res, "-1");
    }
}

private void handleRequest(scope HTTPServerRequest req, scope HTTPServerResponse res)
{
    res.headers["Server"] = "Apache/2.4.52 (Ubuntu)";
    res.headers["X-Powered-By"] = "PHP/8.1.2-1ubuntu2.22";
    auto rawUri = req.requestURI.length ? req.requestURI : "/";
    auto path = normalizeRequestPath(rawUri);
    auto pathname = pathOnly(path);
    if (!limiter.allow(req.peer)) {
        send(res, "-1", 429);
        return;
    }
    if (pathname == config.dashboard.path) {
        res.headers["Location"] = config.dashboard.path ~ "/";
        send(res, "", 308, "text/plain");
        return;
    }

    if (serveStatic(req, res, pathname, config.dashboard.path, "dashboard")) return;
    if (serveStatic(req, res, pathname, "/content", buildPath("endpoints", "content"), true)) return;
    if (pathname == "/songs" || pathname.startsWith("/songs/")) {
        if (serveStatic(req, res, pathname, "/songs", "songs")) return;
        send(res, "Not Found", 404);
        return;
    }

    auto mime = requestContentType(req);
    auto limit = bodyLimitFor(pathname);
    ubyte[] rawBodyBytes;
    string rawBody;
    try {
        if (req.bodyReader !is null) {
            rawBodyBytes = req.bodyReader.readAll();
            rawBody = cast(string)rawBodyBytes.idup;
        }
    } catch (Exception) {
        send(res, "-4");
        return;
    }
    if (rawBodyBytes.length > limit) {
        send(res, "-4");
        return;
    }
    JSONValue body;
    try body = parseBody(rawBody, mime);
    catch (Throwable) { send(res, "-1"); return; }

    if (req.method == HTTPMethod.POST && body.type == JSONType.object && "accountID" in body) {
        auto accountId = jsonString(body["accountID"]);
        if (accountId.length) {
            try {
                auto disabled = getDatabase().execute("SELECT isDisabled FROM accounts WHERE accountID=?", accountId.to!long);
                if (!disabled.empty && disabled.front["isDisabled"].as!int == 1) {
                    send(res, "-1");
                    return;
                }
            } catch (Throwable) {}
        }
    }

    JSONValue query = JSONValue.emptyObject;
    foreach (pair; req.query.byKeyValue) query[pair.key] = JSONValue(pair.value);
    JSONValue headers = JSONValue.emptyObject;
    foreach (key, value; req.headers.byKeyValue) headers[key.toLower] = JSONValue(value);
    JSONValue request = JSONValue.emptyObject;
    request["headers"] = headers;
    request["body"] = body;
    request["query"] = query;
    request["queryString"] = req.queryString;
    request["ip"] = req.peer;
    request["rawBody"] = JSONValue(Base64.encode(rawBodyBytes).idup);
    auto requestJson = request.toString;

    if (handleDashboardRequest(req, res, config, pathname, body, query)) return;

    bool delegated;
    dispatchPluginRequest(httpMethodString(req.method), pathname, requestJson, (string response) {
        delegated = true;
        applyBridgeResponse(res, response);
    });
    if (delegated) return;

    if (pathname.startsWith("/content/")) {
        res.headers["Location"] = "https://geometrydashfiles.b-cdn.net" ~ req.requestURI;
        send(res, "", 302, "text/plain");
        return;
    }
    send(res, "-1");
}

private void gracefulShutdown()
{
    if (shuttingDown) return;
    shuttingDown = true;
    infoWebhook("Server is shutting down..");
    auto signalName = receivedSignalNumber == SIGTERM ? "SIGTERM" : "SIGINT";
    logInfo("\x1b[1;33m⚠ Received ", signalName, ". Cleaning up...\x1b[0m");
    if (listenerStarted) listener.stopListening();
    if (listenerStarted) logInfo("\x1b[1;32m✓ HTTP server closed.\x1b[0m");
    triggerPluginHook("server:shutdown", `{"signal":"shutdown"}`);
    unloadPlugins();
    closeDatabase();
}

private void checkForUpdates()
{
    try {
        auto response = requestHTTP(versionUrl, (scope req) {
            req.method = HTTPMethod.GET;
        });
        scope(exit) response.dropBody();
        if (response.statusCode < 200 || response.statusCode >= 300)
            throw new Exception("HTTP " ~ response.statusCode.to!string);
        auto latestVersion = response.bodyReader.readAllUTF8().strip;
        if (latestVersion.length && latestVersion != versionString) {
            stderr.writeln("\x1b[1;31m⚠ This server is outdated (v", versionString,
                "). Latest version: v", latestVersion, ". Run 'git pull' to update!\x1b[0m");
            warningWebhook("The GDPS is outdated. Please update the GDPS: https://github.com/GiantPreston/GDPSnode");
        }
    } catch (Throwable error) {
        stderr.writeln("\x1b[1;33m⚠ Could not check for updates: ", error.msg, "\x1b[0m");
        warningWebhook("Failed to check for updates. The GDPS may be outdated. Please manually check for updates: https://github.com/GiantPreston/GDPSnode");
    }
}

private void launchUpdateCheck() nothrow
{
    try checkForUpdates();
    catch (Throwable) {}
}

private bool isElevated()
{
    version (Windows) {
        import std.process : executeShell;
        return executeShell("net session >NUL 2>&1").status == 0;
    } else version (Posix) {
        import core.sys.posix.unistd : geteuid;
        return geteuid() == 0;
    }
    return false;
}

private void startServer()
{
    try {
        setLogLevel(LogLevel.none);
        config = loadConfig();
        if (!exists(".env"))
            stderr.writeln("\x1b[1;31m✗ No .env file found! Falling back to defaults...\x1b[0m");
        if (config.dashboard.path == "/dashboard" ||
            config.dashboard.password == "replace-with-a-long-random-password") {
            stderr.writeln("\x1b[1;33m⚠ Default environment variables detected!\x1b[0m");
            stderr.writeln("\x1b[1;33m  Change your DASHBOARD_PASSWORD (if using legacy password) and DASHBOARD_PATH before exposing this server to the internet.\x1b[0m");
            if (!config.dashboard.secureCookies && config.port == 443)
                stderr.writeln("\x1b[1;33m⚠ Running on port 443 without DASHBOARD_SECURE_COOKIES=1. HTTPS recommended!\x1b[0m");
        }
        initializeDatabase();
        limiter = new RateLimiter(60_000, config.security.rateLimitPerMinute);
        loadPlugins(config.plugins.directory, config.plugins.enabled, config);
        auto router = new URLRouter;
        activateDPlugins(router, config, config.plugins.enabled);
        logInfo("Loaded \x1b[1;36m", registry.loadedPluginCount, "\x1b[0m plugins.");
        registry.trigger("server:before_start");
        triggerPluginHook("server:before_start", `{"port":` ~ config.port.to!string ~ `}`);
        ensureMusicLibrary();
        reconcileLevelSchedule();
        registry.trigger("server:ready");
        triggerPluginHook("server:ready", `{"port":` ~ config.port.to!string ~ `,"dashboardPath":"` ~ config.dashboard.path ~ `"}`);

        registerEndpoints(router);
        router.any("*", &handleRequest);
        auto settings = new HTTPServerSettings;
        settings.port = cast(ushort)config.port;
        settings.maxRequestSize = 50 * 1024 * 1024;
        listener = listenHTTP(settings, router);
        listenerStarted = true;
        triggerPluginHook("server:listening", `{"port":` ~ config.port.to!string ~ `}`);
        logInfo("\x1b[1;32m✓ GDPS Running Successfully! Port: ", config.port, "\x1b[0m");
        logInfo("\x1b[1;34m𝐢 Dashboard route: ", config.dashboard.path, "/\x1b[0m");
        runTask(&installSignalCapture);
        infoWebhook("Server has started!");
        runTask(&launchUpdateCheck);
        if (!isElevated() && (config.port == 80 || config.port == 443)) {
            logInfo("\x1b[1;33m⚠ Running on a privileged port without elevated permissions!");
            logInfo("\x1b[1;33m  This server is most likely NOT listening on the set port, to do so, elevate this process.");
        }
    } catch (Exception error) {
        stderr.writeln("\x1b[1;31m✗ Failed to load endpoints:\x1b[0m ", error.msg);
        gracefulShutdown();
    }
}

shared static this() { startServer(); }
shared static ~this() { gracefulShutdown(); }
