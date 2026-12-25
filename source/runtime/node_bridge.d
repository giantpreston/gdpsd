module node_bridge;

import std.process : ProcessPipes, Redirect, pipeProcess, wait;
import std.string : strip;

private ProcessPipes child;
bool bridgeRunning;

void startNodeBridge(string pluginDirectory = "plugins")
{
    if (bridgeRunning) return;
    auto args = ["node", "source/plugins/node-bridge.js", pluginDirectory];
    child = pipeProcess(args, Redirect.stdin | Redirect.stdout | Redirect.stderr);
    bridgeRunning = true;
}

string rpcCall(string requestJson)
{
    if (!bridgeRunning) return "{}";
    child.stdin.writeln(requestJson);
    child.stdin.flush();
    auto response = child.stdout.readln();
    return response.strip.idup;
}

void stopNodeBridge()
{
    if (!bridgeRunning) return;
    try {
        child.stdin.writeln(`{"op":"shutdown"}`);
        child.stdin.flush();
        child.stdin.close();
        wait(child.pid);
    } catch (Throwable) {}
    bridgeRunning = false;
    child = ProcessPipes.init;
}
