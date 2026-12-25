module endpoints;

import vibe.http.router : URLRouter;
import vibe.http.server : HTTPServerRequest, HTTPServerResponse;
import endpoints.accounts : registerAccounts = registerEndpoints;
import endpoints.comments : registerComments = registerEndpoints;
import endpoints.content : registerContent = registerEndpoints;
import endpoints.levels : registerLevels = registerEndpoints;
import endpoints.messages : registerMessages = registerEndpoints;
import endpoints.misc : registerMisc = registerEndpoints;
import endpoints.moderation : registerModeration = registerEndpoints;
import endpoints.rewards : registerRewards = registerEndpoints;
import endpoints.scores : registerScores = registerEndpoints;
import endpoints.social : registerSocial = registerEndpoints;
import endpoints.songs : registerSongs = registerEndpoints;
import endpoints.sounds : registerSounds = registerEndpoints;
import endpoints.threads : registerThreads = registerEndpoints;
import endpoints.users : registerUsers = registerEndpoints;

void registerEndpoints(URLRouter router)
{
    registerAccounts(router);
    registerComments(router);
    registerContent(router);
    registerLevels(router);
    registerMessages(router);
    registerMisc(router);
    registerModeration(router);
    registerRewards(router);
    registerScores(router);
    registerSocial(router);
    registerSongs(router);
    registerSounds(router);
    registerThreads(router);
    registerUsers(router);
}

void notFound(HTTPServerRequest request, HTTPServerResponse response)
{
    import endpoints.responses : text;
    response.statusCode = 404;
    text(response, "-1");
}
