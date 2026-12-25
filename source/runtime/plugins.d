module plugins;

import hooks : Hook, registry;
import node_bridge : bridgeRunning, startNodeBridge, rpcCall, stopNodeBridge;
import config : Config;
import database : getDatabase;
import d2sqlite3 : Database;
import std.file : dirEntries, exists, isDir, SpanMode;
import std.json : JSONValue;
import std.path : buildPath, extension;
import std.string : replace, startsWith, toUpper;
import std.stdio : writefln;
import vibe.http.common : httpMethodFromString;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;

alias DHandler = void delegate(scope HTTPServerRequest, scope HTTPServerResponse) @safe;
alias DPluginInstaller = void delegate(PluginAPI api) @safe;

struct DPluginDefinition
{
    string name;
    DPluginInstaller install;
}

private DPluginDefinition[string] dPlugins;

final class PluginAPI
{
    private URLRouter router;
    private Config config;
    private Database* database;
    private string pluginName;

    private this(URLRouter router, Config config, Database* database, string pluginName)
    {
        this.router = router;
        this.config = config;
        this.database = database;
        this.pluginName = pluginName;
    }

    @property Database* db() { return database; }
    @property Config settings() { return config; }
    @property string name() { return pluginName; }

    void registerHook(string name, Hook callback)
    {
        registry.registerHook(name, callback);
    }

    void addEndpoint(string method, string path, DHandler handler)
    {
        router.match(httpMethodFromString(method.toUpper), path, handler);
    }

    void addDashboardRoute(string method, string path, DHandler handler)
    {
        if (!path.startsWith("/")) path = "/" ~ path;
        router.match(httpMethodFromString(method.toUpper), config.dashboard.path ~ path, handler);
    }
}

void registerDPlugin(string name, DPluginInstaller install)
{
    if (!name.length || install is null) throw new Exception("D plugins need a name and installer");
    if (name in dPlugins) throw new Exception("A D plugin named " ~ name ~ " is already registered");
    dPlugins[name] = DPluginDefinition(name, install);
}

void activateDPlugins(URLRouter router, Config config, bool enabled = true)
{
    if (!enabled) return;
    foreach (name, plugin; dPlugins) {
        try {
            plugin.install(new PluginAPI(router, config, getDatabase(), name));
            registry.addPlugin(name);
        } catch (Exception error) {
            writefln("D plugin failed to load (%s): %s", name, error.msg);
        }
    }
}

struct PluginRoute
{
    string method;
    string path;
    bool dashboard;
}

private JSONValue configPayload(Config config)
{
    JSONValue result = JSONValue.emptyObject;
    result["webhook"] = JSONValue(config.webhook);
    result["port"] = JSONValue(config.port);
    result["publicUrl"] = JSONValue(config.publicUrl);
    result["songBaseUrl"] = JSONValue(config.songBaseUrl);
    result["maxAudioFilesize"] = JSONValue(config.maxAudioFilesize);
    result["newsVersion"] = JSONValue(config.newsVersion);
    result["motd"] = JSONValue(config.motd);
    result["icon"] = JSONValue(config.icon);
    result["proglang"] = JSONValue(config.proglang);
    JSONValue dashboard = JSONValue.emptyObject;
    dashboard["path"] = JSONValue(config.dashboard.path);
    dashboard["user"] = JSONValue(config.dashboard.user);
    dashboard["password"] = JSONValue(config.dashboard.password);
    dashboard["accountId"] = JSONValue(config.dashboard.accountId);
    dashboard["secureCookies"] = JSONValue(config.dashboard.secureCookies);
    dashboard["trustProxyHops"] = JSONValue(config.dashboard.trustProxyHops);
    dashboard["mode"] = JSONValue(config.dashboard.mode);
    result["dashboard"] = dashboard;
    JSONValue plugins = JSONValue.emptyObject;
    plugins["enabled"] = JSONValue(config.plugins.enabled);
    plugins["directory"] = JSONValue(config.plugins.directory);
    result["plugins"] = plugins;
    JSONValue security = JSONValue.emptyObject;
    security["rateLimitPerMinute"] = JSONValue(config.security.rateLimitPerMinute);
    security["dashboardAttemptsPerWindow"] = JSONValue(config.security.dashboardAttemptsPerWindow);
    result["security"] = security;
    return result;
}

private bool hasJavaScriptPlugins(string directory)
{
    if (!exists(directory) || !isDir(directory)) return false;
    foreach (entry; dirEntries(directory, SpanMode.shallow)) {
        if (!entry.isDir && extension(entry.name) == ".js") return true;
        if (entry.isDir && exists(buildPath(entry.name, "index.js"))) return true;
    }
    return false;
}

PluginRoute[] loadPlugins(string directory, bool enabled = true, Config config = Config.init)
{
    PluginRoute[] routes;
    auto jsBridge = exists(buildPath("source", "plugins", "node-bridge.js"));
    if (enabled && jsBridge && hasJavaScriptPlugins(directory)) {
        try {
            startNodeBridge(directory);
            auto response = rpcCall(`{"op":"load","pluginDirectory":"` ~ directory.replace(`\`, `\\`)
                .replace(`"`, `\"`) ~ `","pluginsEnabled":` ~ (enabled ? "true" : "false") ~
                `,"config":` ~ configPayload(config).toString ~ `}`);
            import std.json;
            auto parsed = parseJSON(response);
            if ("routes" in parsed && parsed["routes"].type == JSONType.array) {
                foreach (item; parsed["routes"].array) {
                    routes ~= PluginRoute(
                        item["method"].str,
                        item["path"].str,
                        item["dashboard"].type == JSONType.true_
                    );
                }
            }
            if ("count" in parsed) registry.loadedPluginCount += cast(int)parsed["count"].integer;
        } catch (Exception error) {
            writefln("JavaScript plugin bridge unavailable: %s", error.msg);
        }
    }
    return routes;
}

void triggerPluginHook(string name, string jsonPayload = "{}")
{
    if (!bridgeRunning) return;
    import std.json;
    auto escapedName = name.replace(`\`, `\\`).replace(`"`, `\"`);
    rpcCall(`{"op":"hook","name":"` ~ escapedName ~ `","payload":` ~ jsonPayload ~ `}`);
}

void dispatchPluginRequest(string method, string path, string jsonRequest, void delegate(string) callback)
{
    if (!bridgeRunning) return;
    import std.json;
    auto safeMethod = method.replace(`"`, `\"`);
    auto safePath = path.replace(`"`, `\"`);
    auto response = rpcCall(`{"op":"dispatch","method":"` ~ safeMethod ~ `","path":"` ~ safePath ~ `","request":` ~ jsonRequest ~ `}`);
    callback(response);
}

void unloadPlugins()
{
    stopNodeBridge();
}
