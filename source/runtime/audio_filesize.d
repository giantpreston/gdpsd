module audio_filesize;

import database : getDatabase;
import std.algorithm : sort, uniq;
import std.conv : to;
import std.math : round;
import std.string : split, strip;

enum BYTES_PER_MIB = 1_048_576;
enum MAX_SONG_IDS = 101;
enum MAX_SFX_IDS = 1001;

long parseAudioID(string text)
{
    text = text.strip;
    if (!text.length) return -1;
    foreach (ch; text) if (ch < '0' || ch > '9') return -1;
    try {
        auto id = text.to!long;
        return id <= 9007199254740991L ? id : -1;
    }
    catch (Exception) return -1;
}

long[] parseAudioIDs(string text)
{
    if (!text.length) return [];
    if (text.length > MAX_SFX_IDS * 32) return null;
    long[] ids;
    foreach (part; text.split(",")) {
        auto value = parseAudioID(part);
        if (value < 0) return null;
        if (value) ids ~= value;
    }
    sort(ids);
    return ids.uniq.array;
}

long totalAudioFilesize(long[] songs, long[] sfx)
{
    auto db = getDatabase();
    double songSize, sfxSize;
    if (songs.length) {
        auto statement = db.prepare("SELECT COALESCE(SUM(size),0) FROM songs WHERE ID IN (" ~ placeholders(songs.length) ~ ")");
        foreach (i, id; songs) statement.bind(cast(int)i + 1, id);
        songSize = statement.execute().oneValue!double;
    }
    if (sfx.length) {
        auto statement = db.prepare("SELECT COALESCE(SUM(size),0) FROM sfx WHERE ID IN (" ~ placeholders(sfx.length) ~ ")");
        foreach (i, id; sfx) statement.bind(cast(int)i + 1, id);
        sfxSize = statement.execute().oneValue!double;
    }
    return cast(long)round((songSize + sfxSize) * BYTES_PER_MIB);
}

import std.array : array;
import std.string : join;

private string placeholders(size_t count)
{
    string[] values;
    foreach (_; 0 .. count) values ~= "?";
    return join(values, ",");
}
