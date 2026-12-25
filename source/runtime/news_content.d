module news_content;

import database : getDatabase;
import std.base64 : Base64;
import std.string : replace;

private string encode(string value)
{
    return Base64.encode(cast(ubyte[])value.dup).idup.replace("+", "-").replace("/", "_");
}

string newsVersion()
{
    return getDatabase().execute("SELECT version FROM dashboard_news_settings WHERE id=1").oneValue!int.to!string;
}

string serializeNews()
{
    auto db = getDatabase();
    string[] records;
    foreach (row; db.execute(`SELECT newsID,publishDate,title,body,imageFile,imageWidth,imageHeight,
        imageClickable,imageUrl,buttonLabel,buttonUrl FROM dashboard_news ORDER BY newsID DESC`)) {
        auto body = row["body"].as!string;
        auto image = imageFilename(row["imageFile"].as!string);
        string primary = body.length == 0 && image.length
            ? "1," ~ image ~ "," ~ row["imageWidth"].as!int.to!string ~ "," ~ row["imageHeight"].as!int.to!string ~ "," ~
                row["imageClickable"].as!int.to!string ~ "," ~ encode(row["imageUrl"].as!string)
            : "0," ~ encode(body);
        auto item = "1:" ~ row["newsID"].as!int.to!string ~ ";2:" ~ encode(row["publishDate"].as!string) ~
            ";3:" ~ encode(row["title"].as!string) ~ ";4:" ~ primary;
        auto label = row["buttonLabel"].as!string;
        if (label.length) item ~= "~2," ~ encode(label) ~ "," ~ encode(row["buttonUrl"].as!string);
        if (body.length && image.length) item ~= "~1," ~ image ~ "," ~ row["imageWidth"].as!int.to!string ~ "," ~
            row["imageHeight"].as!int.to!string ~ "," ~ row["imageClickable"].as!int.to!string ~ "," ~ encode(row["imageUrl"].as!string);
        records ~= item;
    }
    auto payload = newsVersion ~ "," ~ records.length.to!string ~ "|" ~ records.join("|");
    return Base64.encode(gzip(cast(ubyte[])payload.dup)).idup.replace("+", "-").replace("/", "_");
}

private string imageFilename(string value)
{
    if (!value.length) return "";
    auto queryAt = value.length;
    foreach (i, ch; value) {
        if (ch == '?' || ch == '#') {
            queryAt = i;
            break;
        }
    }
    auto rawPath = value[0 .. queryAt];
    auto path = rawPath;
    auto scheme = rawPath.indexOf("://");
    if (scheme >= 0) {
        auto slash = rawPath[scheme + 3 .. $].indexOf('/');
        path = slash < 0 ? "" : rawPath[scheme + 3 + slash .. $];
    }
    auto separator = path.lastIndexOf('/');
    auto filename = separator >= 0 ? path[separator + 1 .. $] : path;
    return decodePercent(filename);
}

private string decodePercent(string value)
{
    import std.array : appender;
    auto result = appender!string;
    size_t i;
    while (i < value.length) {
        if (value[i] == '%') {
            if (i + 2 >= value.length) return value;
            auto high = hexValue(value[i + 1]);
            auto low = hexValue(value[i + 2]);
            if (high < 0 || low < 0) return value;
            result.put(cast(char)(high * 16 + low));
            i += 3;
        } else {
            result.put(value[i]);
            i++;
        }
    }
    return result.data;
}

private int hexValue(char ch)
{
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

private ubyte[] gzip(const(ubyte)[] input)
{
    import std.zlib : compress, crc32;
    auto zlibData = compress(input);
    ubyte[] result = [0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0, 0xff];
    result ~= zlibData[2 .. $ - 4];
    auto checksum = crc32(0, input);
    foreach (i; 0 .. 4) result ~= cast(ubyte)(checksum >> (8 * i));
    auto size = cast(uint)input.length;
    foreach (i; 0 .. 4) result ~= cast(ubyte)(size >> (8 * i));
    return result;
}

import std.conv : to;
import std.string : indexOf, lastIndexOf, join;
