module database;

import d2sqlite3;
import std.conv : to;
import config : loadConfig;

private enum canonicalSchema = import("schema.sql");

private Database connection;
private bool initialized;

Database* getDatabase()
{
    if (!initialized) initializeDatabase();
    return &connection;
}

void initializeDatabase()
{
    if (initialized) return;
    auto filename = environmentDatabasePath();
    connection = Database(filename);
    connection.execute("PRAGMA journal_mode = WAL");
    connection.execute("PRAGMA synchronous = NORMAL");
    connection.execute("PRAGMA busy_timeout = 30000");
    connection.execute("PRAGMA wal_autocheckpoint = 1000");
    connection.execute("PRAGMA journal_size_limit = 67108864");
    connection.execute("PRAGMA cache_size = -64000");
    connection.execute("PRAGMA foreign_keys = ON");
    connection.execute("PRAGMA temp_store = MEMORY");
    connection.execute("PRAGMA mmap_size = 268435456");

    connection.run(canonicalSchema);
    migrateSchema();
    connection.execute("PRAGMA optimize");
    initialized = true;
}

private struct ColumnChange
{
    string table;
    string column;
    string definition;
}

private void migrateSchema()
{
    ColumnChange[] removed = [
        {"levels", "levelReports", ""},
        {"songs", "songPriority", ""},
        {"songs", "nongEnum", ""},
        {"songs", "extraArtistIDs", ""},
        {"songs", "isNew", ""},
        {"songs", "newType", ""},
        {"songs", "extraArtistNames", ""},
        {"levels", "extraString", ""},
        {"thread_messages", "isDeleted", ""}
    ];
    ColumnChange[] added = [
        {"songs", "platform", "INTEGER DEFAULT 0"},
        {"profiles", "gF", "INTEGER NOT NULL DEFAULT 0"},
        {"profiles", "gO", "INTEGER NOT NULL DEFAULT 0"},
        {"lib_update_scheduling", "verified", "INTEGER NOT NULL DEFAULT 0"},
        {"levels", "wt", "INTEGER NOT NULL DEFAULT 0"},
        {"levels", "wt2", "INTEGER NOT NULL DEFAULT 0"},
        {"levels", "ts", "INTEGER NOT NULL DEFAULT 0"},
        {"friendships", "friendsSince", "INTEGER NOT NULL DEFAULT 0"},
        {"thread_members", "clearedBeforeID", "INTEGER NOT NULL DEFAULT 0"},
        {"thread_members", "removedAtMessageID", "INTEGER NOT NULL DEFAULT 0"},
        {"accounts", "leaderboardBan", "INTEGER NOT NULL DEFAULT 0"},
        {"dashboard_access", "permissionsVersion", "INTEGER NOT NULL DEFAULT 1"},
        {"notifications", "toAccountID", "INTEGER NOT NULL DEFAULT 0"},
        {"notifications", "notificationMask", "INTEGER NOT NULL DEFAULT 0"},
        {"notifications", "createdAt", "INTEGER NOT NULL DEFAULT 0"},
        {"friendreqs", "ignored", "INTEGER NOT NULL DEFAULT 0"},
        {"modSuggest", "starCoins", "INTEGER NOT NULL DEFAULT 0"},
        {"level_demon_ratings", "mode", "INTEGER NOT NULL DEFAULT 0"},
        {"dashboard_news_settings", "payloadFormatVersion", "INTEGER NOT NULL DEFAULT 0"}
    ];

    connection.execute("BEGIN IMMEDIATE");
    try {
        foreach (change; removed) {
            if (!hasColumn(change.table, change.column)) continue;
            if (change.table == "thread_messages" && change.column == "isDeleted")
                connection.execute("DELETE FROM thread_messages WHERE isDeleted=1");
            connection.execute("ALTER TABLE " ~ change.table ~ " DROP COLUMN " ~ change.column);
        }
        foreach (change; added)
            if (!hasColumn(change.table, change.column))
                connection.execute("ALTER TABLE " ~ change.table ~ " ADD COLUMN " ~ change.column ~ " " ~ change.definition);

        connection.execute(`UPDATE profiles SET mS=CASE WHEN mS=0 THEN 1 ELSE mS END,
            gF=CASE WHEN gF=0 THEN 1 ELSE gF END WHERE modLevel<1 AND (mS=0 OR gF=0)`);
        foreach (row; connection.execute(`SELECT t.threadID FROM threads t WHERE NOT EXISTS (
            SELECT 1 FROM thread_members m WHERE m.threadID=t.threadID AND m.status=1)`)) {
            auto thread = row["threadID"].as!long;
            connection.execute("DELETE FROM thread_messages WHERE threadID=?", thread);
            connection.execute("DELETE FROM thread_members WHERE threadID=?", thread);
            connection.execute("DELETE FROM threads WHERE threadID=?", thread);
        }
        connection.execute("CREATE INDEX IF NOT EXISTS idx_accounts_leaderboardBan ON accounts(leaderboardBan)");
        connection.execute("CREATE INDEX IF NOT EXISTS idx_notifications_recipient ON notifications(toAccountID,notificationID DESC)");
        auto newsVersion = loadConfig().newsVersion.to!int;
        connection.execute("INSERT OR IGNORE INTO dashboard_news_settings(id,version,payloadFormatVersion) VALUES(1,?,2)", newsVersion);
        connection.execute("UPDATE dashboard_news_settings SET version=version+1,payloadFormatVersion=2 WHERE id=1 AND payloadFormatVersion<2");
        if (connection.changes > 0)
            connection.execute("UPDATE dashboard_news_settings SET version=version+1 WHERE id=1");
        connection.execute(`INSERT OR IGNORE INTO dashboard_news(newsID,publishDate,title,body)
            VALUES(1,?,?,?)`, "October 10, 2026", "Welcome to your new GDPSD server!",
            "Welcome to the best alternative to PHP in the GDPS World! Built based on GDPSnode, GDPSD is made so you can use it to have fun with your community without the hassle of Apache/Nginx and PHP. I hope you'll love it, check your dashboard for more important settings and have fun! <3");

        auto legacy = connection.execute(`SELECT 1 FROM sqlite_master WHERE type='table' AND name='dashboard_news_image_redirects'`);
        if (!legacy.empty) {
            connection.execute(`UPDATE dashboard_news SET imageFile='' WHERE imageFile IN
                (SELECT filename FROM dashboard_news_image_redirects)`);
            connection.execute("DROP TABLE dashboard_news_image_redirects");
        }
        setInitialSequence("accounts", 72);
        setInitialSequence("levels", 128);
        connection.execute("COMMIT");
    } catch (Exception error) {
        connection.execute("ROLLBACK");
        throw error;
    }
}

private bool hasColumn(string table, string column)
{
    foreach (row; connection.execute("PRAGMA table_info(" ~ table ~ ")"))
        if (row["name"].as!string == column) return true;
    return false;
}

private void setInitialSequence(string table, long firstId)
{
    if (!connection.execute("SELECT 1 FROM " ~ table ~ " LIMIT 1").empty) return;
    auto result = connection.execute("UPDATE sqlite_sequence SET seq=? WHERE name=?", firstId - 1, table);
    if (connection.changes == 0)
        connection.execute("INSERT INTO sqlite_sequence(name,seq) VALUES(?,?)", table, firstId - 1);
}

private string environmentDatabasePath()
{
    import std.process : environment;
    auto path = environment.get("GDPS_DATABASE_PATH", "gd_server.db");
    return path.length ? path : "gd_server.db";
}

void closeDatabase()
{
    if (!initialized) return;
    try connection.execute("PRAGMA wal_checkpoint(FULL)");
    catch (Throwable) {}
    connection.close();
    initialized = false;
}
