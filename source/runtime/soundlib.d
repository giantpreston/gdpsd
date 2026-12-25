module soundlib;

import database : getDatabase;
import std.base64 : Base64;
import std.string : split, strip, toLower;
import std.conv : to;
import std.zlib : uncompress;

string decodeLibrary(string data)
{
    try {
        auto compressed = Base64.decode(data.strip.replace("-", "+").replace("_", "/"));
        return cast(string)uncompress(compressed);
    } catch (Exception) { return ""; }
}

string[] parseMusicLibrary(string data)
{
    string[] statements;
    auto parts = data.split("|");
    if (parts.length < 3) return statements;
    string[string] artists;
    foreach (entry; parts[1].split(";")) {
        auto fields = entry.split(",");
        if (fields.length >= 2 && fields[0].length) artists[fields[0].strip] = fields[1].strip;
    }
    auto db = getDatabase();
    foreach (entry; parts[2].split(";")) {
        auto fields = entry.split(",");
        if (fields.length < 4 || !fields[0].length) continue;
        auto id = fields[0].strip.to!long;
        auto artistId = fields[2].strip.to!long;
        auto size = fields[3].strip.to!double / 1048576.0;
        auto name = fields[1].strip;
        auto artistKey = artistId.to!string;
        auto artistName = artistKey in artists ? artists[artistKey] : "";
        auto platform = fields.length > 6 ? fields[6].strip.to!int : 0;
        db.execute("INSERT OR REPLACE INTO songs(ID,name,artistID,artistName,link,platform,size) VALUES(?,?,?,?,?,?,?)",
            id, name, artistId, artistName, "-", platform, size);
        statements ~= id.to!string;
    }
    return statements;
}

int parseSfxLibrary(string data)
{
    int count;
    auto db = getDatabase();
    foreach (entry; data.split(";")) {
        auto fields = entry.split(",");
        if (fields.length < 3) continue;
        auto size = fields.length > 3 && fields[3].length ? fields[3] : (fields.length > 4 ? fields[4] : "0");
        if (size == "0") continue;
        db.execute("INSERT OR REPLACE INTO sfx(ID,name,size) VALUES(?,?,?)",
            fields[0].to!int, fields[1], (size.to!double / 1048576.0));
        count++;
    }
    return count;
}

void ensureMusicLibrary()
{
    auto db = getDatabase();
    db.execute(`INSERT OR IGNORE INTO lib_update_scheduling(id,version,scheduled,verified)
        VALUES(0,0,0,0)`);
}

import std.string : replace;
