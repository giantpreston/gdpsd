module endpoints.auth;

import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.forms : field;
import endpoints.responses : text;

enum commonSecret = "Wmfd2893gb7";
enum accountSecret = "Wmfv3899gc9";
enum levelSecret = "Wmfv2898gc9";
enum modSecret = "Wmfp3879gc3";

bool authorize(HTTPServerRequest request, HTTPServerResponse response, string expected, string failure = "-1")
{
    if (field(request, "secret") != expected) {
        text(response, failure);
        return false;
    }
    return true;
}

bool common(HTTPServerRequest request, HTTPServerResponse response)
{
    return authorize(request, response, commonSecret);
}

bool account(HTTPServerRequest request, HTTPServerResponse response)
{
    return authorize(request, response, accountSecret);
}

bool level(HTTPServerRequest request, HTTPServerResponse response)
{
    return authorize(request, response, levelSecret);
}

bool moderation(HTTPServerRequest request, HTTPServerResponse response)
{
    return authorize(request, response, modSecret);
}
