module content_cleanup;

import database : getDatabase;
import utils : creatorPointsForRating;
import d2sqlite3 : ColumnData;
import std.conv : to;
import std.string : split, join;
import std.array : array;

void cleanupListRelatedData(long listId)
{
    auto db = getDatabase();
    auto negativeId = -listId;
    db.execute("DELETE FROM levelscores WHERE levelID = ?", negativeId);
    db.execute("DELETE FROM platscores WHERE levelID = ?", negativeId);
    db.execute("DELETE FROM content_increments WHERE contentType = 'likes_comments' AND contentID IN (SELECT commentID FROM comments WHERE levelID = ?)", negativeId);
    db.execute("DELETE FROM comments WHERE levelID = ?", negativeId);
    db.execute("DELETE FROM content_increments WHERE contentID = ? AND contentType IN ('list', 'likes_lists')", listId);
}

void cleanupSongReferences(long songId)
{
    auto db = getDatabase();
    db.execute("UPDATE levels SET songID=0 WHERE songID=?", songId);
    foreach (row; db.execute("SELECT levelID,songIDs FROM levels WHERE songIDs!=''")) {
        auto ids = row["songIDs"].as!string.split(",");
        import std.algorithm : filter;
        auto remaining = ids.filter!(id => id != songId.to!string).array;
        if (remaining.length != ids.length)
            db.execute("UPDATE levels SET songIDs=? WHERE levelID=?", remaining.join(","), row["levelID"].as!long);
    }
}

void cleanupLevelRelatedData(long levelId, long accountId, int stars, int featured, int epic)
{
    auto db = getDatabase();
    auto points = creatorPointsForRating(stars, featured ? epic + 1 : 0);
    if (points) db.execute("UPDATE profiles SET creatorPoints = creatorPoints - ? WHERE accountID = ?", points, accountId);
    foreach (table; ["level_ratings", "level_demon_ratings", "modSuggest", "level_schedule", "levelscores", "platscores"])
        db.execute("DELETE FROM " ~ table ~ " WHERE levelID = ?", levelId);
    db.execute("DELETE FROM content_increments WHERE contentID = ? AND contentType IN ('level', 'likes_levels', 'demon_rating')", levelId);
    db.execute("DELETE FROM content_increments WHERE contentType = 'likes_comments' AND contentID IN (SELECT commentID FROM comments WHERE levelID = ?)", levelId);
    db.execute("DELETE FROM comments WHERE levelID = ?", levelId);
    foreach (row; db.execute("SELECT listID, listLevels FROM lists")) {
        auto ids = row["listLevels"].as!string.split(",");
        import std.algorithm : filter;
        auto remaining = ids.filter!(id => id != levelId.to!string).array;
        if (remaining.length == ids.length) continue;
        if (!remaining.length) {
            cleanupListRelatedData(row["listID"].as!long);
            db.execute("DELETE FROM lists WHERE listID = ?", row["listID"].as!long);
        } else {
            db.execute("UPDATE lists SET listLevels = ?, listVersion = listVersion + 1, updateDate = unixepoch() WHERE listID = ?",
                remaining.join(","), row["listID"].as!long);
        }
    }
    db.execute("DELETE FROM gauntlets WHERE level1=? OR level2=? OR level3=? OR level4=? OR level5=?",
        levelId, levelId, levelId, levelId, levelId);
}

