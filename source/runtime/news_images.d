module news_images;

import std.file : mkdirRecurse, write, dirEntries, SpanMode, isFile, remove;
import std.path : buildPath, extension;
import std.uuid : randomUUID;
import std.algorithm : sort;
import database : getDatabase;

enum MaxImageSize = 10 * 1024 * 1024;
string imageDirectory = buildPath("endpoints", "content", "news");

string imageExtension(const(ubyte)[] bytes)
{
    if (bytes.length >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff) return ".jpg";
    immutable ubyte[8] png = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
    if (bytes.length >= 8 && bytes[0 .. 8] == png[]) return ".png";
    return "";
}

string saveImage(const(ubyte)[] data)
{
    if (!data.length || data.length > MaxImageSize) throw new Exception("News images must be between 1 byte and 10 MB");
    auto ext = imageExtension(data);
    if (!ext.length) throw new Exception("Use a JPG or PNG image");
    mkdirRecurse(imageDirectory);
    auto filename = "news_" ~ randomUUID().toString ~ ext;
    write(buildPath(imageDirectory, filename), data);
    return filename;
}

string[] listNewsImages()
{
    mkdirRecurse(imageDirectory);
    string[] files;
    foreach (entry; dirEntries(imageDirectory, SpanMode.shallow)) {
        if (entry.isFile && (extension(entry.name) == ".jpg" || extension(entry.name) == ".png"))
            files ~= entry.name;
    }
    sort(files);
    return files;
}

int removeUnusedNewsImages()
{
    auto db = getDatabase();
    string[string] used;
    foreach (row; db.execute("SELECT imageFile FROM dashboard_news WHERE imageFile != ''"))
        used[row["imageFile"].as!string] = "1";
    int count;
    foreach (filename; listNewsImages()) {
        if (filename.startsWith("news_") && filename !in used && filename.length == 45) {
            remove(buildPath(imageDirectory, filename));
            count++;
        }
    }
    return count;
}

import std.string : startsWith;
