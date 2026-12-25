module level_schedule;

import database : getDatabase;
import utils : addNotification;
import std.datetime : Clock;

private int targetNumber(string type, int slot)
{
    if (type == "weekly") return slot + 100000;
    if (type == "event") return slot + 200000;
    return slot;
}

void reconcileLevelSchedule(long now = Clock.currTime.toUnixTime)
{
    auto db = getDatabase();
    db.execute("BEGIN IMMEDIATE");
    try {
        foreach (row; db.execute(`SELECT s.scheduleID, s.type, s.slot, s.levelID, s.expiresAt
            FROM level_schedule s JOIN levels l ON l.levelID = s.levelID
            WHERE s.applied IN (0,1,2) AND s.expiresAt <= ? AND l.dailyNumber = 0
            ORDER BY s.startsAt, s.scheduleID`, now)) {
            db.execute("UPDATE levels SET dailyNumber=?, dailyTime=? WHERE levelID=? AND dailyNumber=0",
                targetNumber(row["type"].as!string, row["slot"].as!int),
                row["expiresAt"].as!long, row["levelID"].as!long);
        }
        foreach (row; db.execute(`SELECT s.scheduleID, s.type, s.slot, s.levelID, s.expiresAt
            FROM level_schedule s JOIN levels l ON l.levelID=s.levelID
            WHERE s.applied=0 AND s.startsAt<=? AND s.expiresAt>? ORDER BY s.startsAt DESC,s.scheduleID DESC`, now, now)) {
            auto scheduleId = row["scheduleID"].as!long;
            auto type = row["type"].as!string;
            auto slot = row["slot"].as!int;
            auto levelId = row["levelID"].as!long;
            auto expiresAt = row["expiresAt"].as!long;
            db.execute("UPDATE levels SET dailyNumber=?, dailyTime=? WHERE levelID=?",
                targetNumber(type, slot), expiresAt, levelId);
            db.execute("UPDATE level_schedule SET applied=1 WHERE scheduleID=?", scheduleId);
        }
        db.execute("UPDATE level_schedule SET applied=2 WHERE applied IN (0,1) AND expiresAt<=?", now);
        db.execute("COMMIT");
    } catch (Exception error) {
        db.execute("ROLLBACK");
        throw error;
    }
    foreach (row; db.execute(`SELECT l.accountID,l.levelID,l.levelName,p.userName
        FROM level_schedule s JOIN levels l ON l.levelID=s.levelID
        LEFT JOIN profiles p ON p.accountID=l.accountID
        WHERE s.type='daily' AND s.applied=1 AND s.startsAt<=? AND s.expiresAt>?`, now, now)) {
        auto owner = row["accountID"].as!int;
        auto level = row["levelID"].as!int;
        auto username = row["userName"].as!string;
        addNotification(owner, 15, "Daily!", "<cg>" ~ username ~ "</c>'s level is now <cy>daily!</c>", level, owner, username);
    }
}
