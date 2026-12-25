module endpoints.database;

import d2sqlite3;
import core.memory : GC;
import std.conv : to;
import database : getDatabase;

alias Record = string[string];

Database connection()
{
    return *getDatabase();
}

Record[] query(Args...)(string sql, Args args)
{
    auto db = getDatabase();
    auto statement = db.prepare(sql);
    static if (Args.length) statement.bindAll(args);
    auto results = statement.execute();
    Record[] rows;
    foreach (ref row; results) {
        Record record;
        foreach (i; 0 .. row.length) record[row.columnName(i)] = row.peek!string(i);
        rows ~= record;
    }
    return rows;
}

Record[] queryParams(string sql, string[] args)
{
    auto statement = getDatabase().prepare(sql);
    foreach (i, value; args) statement.bind(cast(int) i + 1, value);
    auto results = statement.execute();
    Record[] rows;
    foreach (ref row; results) {
        Record record;
        foreach (i; 0 .. row.length) record[row.columnName(i)] = row.peek!string(i);
        rows ~= record;
    }
    return rows;
}

Record* first(Args...)(string sql, Args args)
{
    auto rows = query(sql, args);
    if (!rows.length) return null;
    auto record = cast(Record*) GC.malloc(Record.sizeof);
    *record = rows[0];
    return record;
}

long execute(Args...)(string sql, Args args)
{
    auto db = getDatabase();
    auto statement = db.prepare(sql);
    static if (Args.length) statement.bindAll(args);
    auto result = statement.execute();
    while (!result.empty) result.popFront();
    return db.changes;
}

long executeParams(string sql, string[] args)
{
    auto db = getDatabase();
    auto statement = db.prepare(sql);
    foreach (i, value; args) statement.bind(cast(int) i + 1, value);
    auto result = statement.execute();
    while (!result.empty) result.popFront();
    return db.changes;
}

long lastInsertRowid()
{
    return getDatabase().lastInsertRowid;
}
