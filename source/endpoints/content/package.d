module endpoints.content;

import std.file : exists, read;
import std.path : buildPath;
import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.responses : bytes, text;
import news_content : currentNewsVersion = newsVersion, serializeNews;

void registerEndpoints(URLRouter router)
{
    router.get("/content/news/news.dat", &news);
    router.get("/content/news/news_version.txt", &newsVersion);
    router.get("/content/news/info.txt", &newsInfo);
}

private void news(HTTPServerRequest request, HTTPServerResponse response)
{
    response.contentType = "application/octet-stream";
    text(response, serializeNews(), "application/octet-stream");
}

private void newsVersion(HTTPServerRequest request, HTTPServerResponse response)
{
    text(response, currentNewsVersion());
}

private void newsInfo(HTTPServerRequest request, HTTPServerResponse response)
{
    auto path = buildPath("endpoints", "content", "news", "info.txt");
    if (!exists(path)) return text(response, "");
    text(response, cast(string) read(path));
}
