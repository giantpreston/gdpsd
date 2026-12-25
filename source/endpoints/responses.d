module endpoints.responses;

import vibe.http.server : HTTPServerResponse;

void text(HTTPServerResponse response, string body, string contentType = "text/plain; charset=utf-8")
{
    response.writeBody(body, contentType);
}

void bytes(HTTPServerResponse response, const(ubyte)[] body, string contentType = "application/octet-stream")
{
    response.writeBody(body, contentType);
}
